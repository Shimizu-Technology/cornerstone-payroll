import { useCallback, useEffect, useMemo, useState, type FormEvent } from 'react';
import { useSearchParams } from 'react-router';
import { Clock, RefreshCw, Trash2 } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { DemoBadge } from '@/components/ui/demo-badge';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { useCompany } from '@/contexts/CompanyContext';
import { ApiError } from '@/services/api';
import {
  accountingHandoffApi,
  type AccountingHandoffMetrics,
  type AccountingHandoffPayPeriod,
  type AccountingHandoffSession,
  type AccountingHandoffSummaryResponse,
  type AccountingTargetSystem,
} from '@/services/accounting-handoff';

const MAX_MINUTES = 10080;
const MAX_ERRORS = 10000;
const DEFAULT_TARGET_SYSTEM: AccountingTargetSystem = 'quickbooks';
const TARGET_SYSTEM_FALLBACK = [
  { value: 'quickbooks' as const, label: 'QuickBooks' },
  { value: 'other' as const, label: 'Other accounting system' },
];

interface FormState {
  payPeriodId: string;
  targetSystem: AccountingTargetSystem;
  minutes: string;
  errors: string;
  notes: string;
}

const EMPTY_FORM: FormState = { payPeriodId: '', targetSystem: DEFAULT_TARGET_SYSTEM, minutes: '', errors: '0', notes: '' };

function parseWholeNumber(value: string): number | null {
  const trimmed = value.trim();
  if (!/^\d+$/.test(trimmed)) return null;
  return Number(trimmed);
}

function validateLogForm(form: FormState): { minutes?: string; errors?: string } {
  const result: { minutes?: string; errors?: string } = {};
  const minutes = parseWholeNumber(form.minutes);
  if (minutes === null || minutes < 1) result.minutes = 'Enter the minutes spent as a whole number above 0.';
  else if (minutes > MAX_MINUTES) result.minutes = 'Enter at most 10,080 minutes (one week).';
  const errors = parseWholeNumber(form.errors);
  if (errors === null) result.errors = 'Enter the number of errors as a whole number, 0 or more.';
  else if (errors > MAX_ERRORS) result.errors = 'Enter at most 10,000 errors.';
  return result;
}

function formatMinutes(value: number | null): string {
  if (value === null) return '—';
  return value.toLocaleString('en-US', { maximumFractionDigits: 1 });
}

function formatHours(value: number): string {
  return value.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
}

function formatRate(value: number | null): string {
  if (value === null) return '—';
  return `${(value * 100).toLocaleString('en-US', { maximumFractionDigits: 1 })}%`;
}

function formatDate(value: string, options: Intl.DateTimeFormatOptions): string {
  const date = new Date(`${value}T00:00:00Z`);
  if (Number.isNaN(date.getTime())) return value;
  return date.toLocaleDateString('en-US', { ...options, timeZone: 'UTC' });
}

function payPeriodLabel(period: AccountingHandoffPayPeriod): string {
  const start = formatDate(period.start_date, { month: 'short', day: 'numeric' });
  const end = formatDate(period.end_date, { month: 'short', day: 'numeric', year: 'numeric' });
  const paid = formatDate(period.pay_date, { month: 'short', day: 'numeric' });
  return `${start} – ${end} · paid ${paid}${period.cycle !== 'regular' ? ` · ${period.cycle.replace(/_/g, ' ')}` : ''}`;
}

function formatChstTimestamp(value: string): string {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;
  return `${date.toLocaleString('en-US', {
    month: 'short',
    day: 'numeric',
    year: 'numeric',
    hour: 'numeric',
    minute: '2-digit',
    timeZone: 'Pacific/Guam',
  })} ChST`;
}

function errorText(failure: unknown, fallback: string): string {
  return failure instanceof Error && failure.message ? failure.message : fallback;
}

function MetricsBar({ metrics, label, testIdPrefix }: { metrics: AccountingHandoffMetrics; label: string; testIdPrefix: string }) {
  const items = [
    { key: 'runs', label: 'Runs logged', value: metrics.runs_logged.toLocaleString('en-US') },
    { key: 'median', label: 'Median min / run', value: formatMinutes(metrics.median_minutes) },
    { key: 'mean', label: 'Mean min / run', value: formatMinutes(metrics.mean_minutes) },
    { key: 'hours', label: 'Total hours', value: formatHours(metrics.total_hours) },
    { key: 'error-rate', label: 'Runs with errors', value: formatRate(metrics.error_rate) },
  ];

  return (
    <div>
      <dl aria-label={label} className="grid grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-5">
        {items.map(item => (
          <div key={item.key} className="rounded-xl border border-neutral-200 bg-white p-4 shadow-2xs">
            <dt className="text-xs font-semibold uppercase tracking-wide text-neutral-600">{item.label}</dt>
            <dd data-testid={`${testIdPrefix}-${item.key}`} className="mt-1 text-2xl font-bold tabular-nums text-neutral-950">
              {item.value}
            </dd>
          </div>
        ))}
      </dl>
      <p className="mt-2 text-xs text-neutral-600" data-testid={`${testIdPrefix}-errors-detail`}>
        {metrics.runs_logged > 0
          ? `${metrics.runs_with_errors} of ${metrics.runs_logged} runs had at least one error · ${metrics.total_errors} errors caught in total`
          : 'No sessions logged yet.'}
      </p>
    </div>
  );
}

export function AccountingHandoff() {
  const { activeCompanyId } = useCompany();
  const [searchParams, setSearchParams] = useSearchParams();
  const clientFilter = searchParams.get('client') ?? '';
  const systemFilter = (searchParams.get('system') ?? '') as AccountingTargetSystem | '';
  const showDemo = searchParams.get('demo') === '1';

  const [data, setData] = useState<AccountingHandoffSummaryResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<{ forbidden: boolean; staleFilter: boolean; message: string } | null>(null);
  const [reloadKey, setReloadKey] = useState(0);
  const [logCompanyId, setLogCompanyId] = useState<number | null>(activeCompanyId);
  const [form, setForm] = useState<FormState>(EMPTY_FORM);
  const [fieldErrors, setFieldErrors] = useState<{ minutes?: string; errors?: string }>({});
  const [submitting, setSubmitting] = useState(false);
  const [feedback, setFeedback] = useState<{ tone: 'success' | 'error'; message: string } | null>(null);
  const [removeFeedback, setRemoveFeedback] = useState<{ tone: 'success' | 'error'; message: string } | null>(null);
  const [removingId, setRemovingId] = useState<number | null>(null);

  const updateFilter = useCallback((key: 'client' | 'system' | 'demo', value: string) => {
    setSearchParams(previous => {
      const next = new URLSearchParams(previous);
      if (value) next.set(key, value);
      else next.delete(key);
      return next;
    }, { replace: true });
  }, [setSearchParams]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    accountingHandoffApi.summary({
      company_id: clientFilter ? Number(clientFilter) : null,
      target_system: systemFilter,
      include_demo: showDemo,
      active_company_id: logCompanyId,
    }, controller.signal)
      .then(response => {
        if (controller.signal.aborted) return;
        setData(response);
        setLoadError(null);
      })
      .catch(failure => {
        if (controller.signal.aborted) return;
        const status = failure instanceof ApiError ? failure.status : null;
        const forbidden = status === 403;
        // A saved or shared link can name a client this person no longer reaches.
        const staleFilter = !forbidden && Boolean(clientFilter || systemFilter) && (status === 404 || status === 422);
        setLoadError({
          forbidden,
          staleFilter,
          message: forbidden
            ? 'You do not have access to the re-keying log. Ask an admin for payroll operations access.'
            : staleFilter
              ? 'This filter no longer matches a client you can see. Clear the filters to see the whole log.'
              : errorText(failure, 'Could not load the re-keying log.'),
        });
      })
      .finally(() => {
        if (!controller.signal.aborted) setLoading(false);
      });
    return () => controller.abort();
  }, [clientFilter, systemFilter, showDemo, logCompanyId, reloadKey]);

  const loggableCompanies = useMemo(() => (data?.meta.companies ?? []).filter(company => company.can_log), [data]);

  // Default the log form to the workspace's client, else the first client that can log.
  useEffect(() => {
    if (!data || loggableCompanies.length === 0) return;
    if (logCompanyId && loggableCompanies.some(company => company.id === logCompanyId)) return;
    setLogCompanyId(loggableCompanies[0].id);
  }, [data, loggableCompanies, logCompanyId]);

  const activeCompany = data?.meta.active_company?.id === logCompanyId ? data?.meta.active_company : null;
  const payPeriods = activeCompany?.can_log ? activeCompany.pay_periods : [];
  const targetSystems = data?.meta.target_systems?.length ? data.meta.target_systems : TARGET_SYSTEM_FALLBACK;
  const canLogAnywhere = loggableCompanies.length > 0;
  const selectedFilterCompany = (data?.meta.companies ?? []).find(company => String(company.id) === clientFilter);
  // Picking a demo client always shows its demo totals; the checkbox says so.
  const demoForcedBySelection = selectedFilterCompany?.demo === true;
  const demoShown = showDemo || demoForcedBySelection;
  const clearFilters = useCallback(() => {
    setSearchParams(previous => {
      const next = new URLSearchParams(previous);
      next.delete('client');
      next.delete('system');
      return next;
    }, { replace: true });
  }, [setSearchParams]);
  const canRemoveFor = useCallback(
    (companyId: number) => loggableCompanies.some(company => company.id === companyId),
    [loggableCompanies],
  );

  const handleSubmit = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    setFeedback(null);
    const errors = validateLogForm(form);
    setFieldErrors(errors);
    if (errors.minutes || errors.errors || !logCompanyId) return;

    setSubmitting(true);
    try {
      await accountingHandoffApi.log({
        company_id: logCompanyId,
        pay_period_id: form.payPeriodId ? Number(form.payPeriodId) : null,
        target_system: form.targetSystem,
        minutes_spent: Number(form.minutes.trim()),
        error_count: Number(form.errors.trim()),
        error_notes: form.notes.trim() || undefined,
      });
      const loggedCompany = loggableCompanies.find(company => company.id === logCompanyId);
      const hiddenByFilters = (clientFilter !== '' && Number(clientFilter) !== logCompanyId)
        || (systemFilter !== '' && systemFilter !== form.targetSystem);
      const revealDemo = loggedCompany?.demo === true && !demoShown && !hiddenByFilters;
      setForm({ ...EMPTY_FORM, targetSystem: form.targetSystem });
      setFeedback({
        tone: 'success',
        message: hiddenByFilters
          ? 'Session logged. The current filters hide it; clear them to see it below.'
          : revealDemo
            ? 'Session logged. Demo clients are now shown so you can see it below.'
            : 'Session logged. The summary below now includes it.',
      });
      if (revealDemo) updateFilter('demo', '1');
      setReloadKey(key => key + 1);
    } catch (failure) {
      setFeedback({ tone: 'error', message: errorText(failure, 'Could not log this session.') });
    } finally {
      setSubmitting(false);
    }
  };

  const handleRemove = async (session: AccountingHandoffSession) => {
    if (!window.confirm(`Remove the ${session.minutes_spent}-minute session for ${session.company_name}? It will no longer count in the summary.`)) return;
    setRemovingId(session.id);
    setRemoveFeedback(null);
    try {
      await accountingHandoffApi.remove(session.id);
      setRemoveFeedback({ tone: 'success', message: 'Session removed.' });
      setReloadKey(key => key + 1);
    } catch (failure) {
      setRemoveFeedback({ tone: 'error', message: errorText(failure, 'Could not remove this session.') });
    } finally {
      setRemovingId(null);
    }
  };

  const live = data?.summary.live;
  const demo = data?.summary.demo ?? null;
  const hiddenDemoRuns = !demo ? data?.summary.demo_runs_logged ?? 0 : 0;

  return (
    <>
      <Header
        contextLabel="Staff Operations"
        contextValue="Accounting re-keying"
        title="Time spent copying into the books"
        description="Log how long it takes to re-key each committed payroll into QuickBooks, and how many errors you catch, so a future journal export is judged on real numbers."
        actions={
          <Button variant="outline" onClick={() => setReloadKey(key => key + 1)} disabled={loading}>
            <RefreshCw className="mr-1.5 h-4 w-4" aria-hidden="true" />
            Refresh
          </Button>
        }
      />

      <div className="space-y-5 p-4 sm:p-6 lg:p-8" aria-busy={loading}>
        {loadError && (
          <Alert tone="error">
            <p>{loadError.message}</p>
            {loadError.staleFilter ? (
              <Button className="mt-2 min-h-11 sm:min-h-9 sm:pointer-coarse:min-h-11" size="sm" variant="outline" onClick={clearFilters}>
                Clear filters
              </Button>
            ) : !loadError.forbidden && (
              <Button className="mt-2 min-h-11 sm:min-h-9 sm:pointer-coarse:min-h-11" size="sm" variant="outline" onClick={() => setReloadKey(key => key + 1)}>
                Try again
              </Button>
            )}
          </Alert>
        )}

        {!data && loading && !loadError && (
          <p role="status" className="rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-600">
            Loading the re-keying log…
          </p>
        )}

        {data && !loadError?.forbidden && (
          <>
            {/* Log a session */}
            <section aria-labelledby="log-session-heading" className="rounded-xl border border-neutral-200 bg-white p-4 shadow-2xs sm:p-5">
              <div className="flex items-center gap-2">
                <Clock className="h-5 w-5 shrink-0 text-primary-700" aria-hidden="true" />
                <h2 id="log-session-heading" className="text-base font-semibold text-neutral-950">Log a re-keying session</h2>
              </div>

              {!canLogAnywhere ? (
                <Alert tone="info" className="mt-3">
                  Logging is off for every client you can reach. Turn on Register import across tax years for a client to log
                  sessions. Sessions already logged stay visible below.
                </Alert>
              ) : (
                <form className="mt-4 grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3" onSubmit={handleSubmit} noValidate>
                  <div>
                    <Label htmlFor="log-client">Client</Label>
                    <Select
                      id="log-client"
                      value={logCompanyId ? String(logCompanyId) : ''}
                      onChange={event => {
                        setLogCompanyId(event.target.value ? Number(event.target.value) : null);
                        setForm(current => ({ ...current, payPeriodId: '' }));
                      }}
                    >
                      {loggableCompanies.map(company => (
                        <option key={company.id} value={String(company.id)}>
                          {company.name}{company.demo ? ' (Demo)' : ''}
                        </option>
                      ))}
                    </Select>
                  </div>
                  <div>
                    <Label htmlFor="log-pay-period">Committed payroll (optional)</Label>
                    <Select
                      id="log-pay-period"
                      value={form.payPeriodId}
                      onChange={event => setForm(current => ({ ...current, payPeriodId: event.target.value }))}
                      disabled={!activeCompany}
                    >
                      <option value="">Not tied to one payroll</option>
                      {payPeriods.map(period => (
                        <option key={period.id} value={String(period.id)}>{payPeriodLabel(period)}</option>
                      ))}
                    </Select>
                  </div>
                  <div>
                    <Label htmlFor="log-target-system">Accounting system</Label>
                    <Select
                      id="log-target-system"
                      value={form.targetSystem}
                      onChange={event => setForm(current => ({ ...current, targetSystem: event.target.value as AccountingTargetSystem }))}
                    >
                      {targetSystems.map(system => (
                        <option key={system.value} value={system.value}>{system.label}</option>
                      ))}
                    </Select>
                  </div>
                  <div>
                    <Label htmlFor="log-minutes">Minutes spent</Label>
                    <Input
                      id="log-minutes"
                      inputMode="numeric"
                      autoComplete="off"
                      placeholder="e.g. 45"
                      value={form.minutes}
                      aria-invalid={Boolean(fieldErrors.minutes)}
                      aria-describedby="log-minutes-error"
                      onChange={event => setForm(current => ({ ...current, minutes: event.target.value }))}
                    />
                    <p id="log-minutes-error" className="mt-1 min-h-8 text-xs text-danger-700">{fieldErrors.minutes ?? ''}</p>
                  </div>
                  <div>
                    <Label htmlFor="log-errors">Errors caught</Label>
                    <Input
                      id="log-errors"
                      inputMode="numeric"
                      autoComplete="off"
                      value={form.errors}
                      aria-invalid={Boolean(fieldErrors.errors)}
                      aria-describedby="log-errors-error"
                      onChange={event => setForm(current => ({ ...current, errors: event.target.value }))}
                    />
                    <p id="log-errors-error" className="mt-1 min-h-8 text-xs text-danger-700">{fieldErrors.errors ?? ''}</p>
                  </div>
                  <div className="sm:col-span-2 lg:col-span-1">
                    <Label htmlFor="log-notes">Error notes (optional)</Label>
                    <Textarea
                      id="log-notes"
                      rows={2}
                      maxLength={2000}
                      placeholder="What went wrong, if anything"
                      value={form.notes}
                      onChange={event => setForm(current => ({ ...current, notes: event.target.value }))}
                    />
                  </div>
                  <div className="flex flex-col gap-2 sm:col-span-2 sm:flex-row sm:items-center lg:col-span-3">
                    <Button
                      type="submit"
                      className="min-h-11 w-full sm:w-auto"
                      loading={submitting}
                      loadingLabel="Logging…"
                      disabled={!logCompanyId}
                    >
                      Log session
                    </Button>
                    <p
                      role="status"
                      data-testid="log-feedback"
                      className={`min-h-6 text-sm ${feedback?.tone === 'error' ? 'text-danger-700' : 'text-success-700'}`}
                    >
                      {feedback?.message ?? ''}
                    </p>
                  </div>
                </form>
              )}
            </section>

            {/* Filters */}
            <section aria-label="Summary filters" className="grid grid-cols-1 gap-3 rounded-xl border border-neutral-200 bg-white p-4 sm:grid-cols-3">
              <div>
                <Label htmlFor="filter-client" className="text-xs text-neutral-600">Client</Label>
                <Select id="filter-client" value={clientFilter} onChange={event => updateFilter('client', event.target.value)}>
                  <option value="">All clients</option>
                  {data.meta.companies.map(company => (
                    <option key={company.id} value={String(company.id)}>
                      {company.name}{company.demo ? ' (Demo)' : ''}
                    </option>
                  ))}
                </Select>
              </div>
              <div>
                <Label htmlFor="filter-system" className="text-xs text-neutral-600">Accounting system</Label>
                <Select id="filter-system" value={systemFilter} onChange={event => updateFilter('system', event.target.value)}>
                  <option value="">All systems</option>
                  {targetSystems.map(system => (
                    <option key={system.value} value={system.value}>{system.label}</option>
                  ))}
                </Select>
              </div>
              <label className="flex min-h-11 items-center gap-2 self-end text-sm text-neutral-800">
                <input
                  type="checkbox"
                  className="h-5 w-5 rounded border-neutral-300"
                  checked={demoShown}
                  disabled={demoForcedBySelection}
                  onChange={event => updateFilter('demo', event.target.checked ? '1' : '')}
                />
                <span>
                  Show demo clients
                  {demoForcedBySelection && <span className="block text-xs text-neutral-600">On while a demo client is selected</span>}
                </span>
              </label>
            </section>

            {/* Firm summary */}
            <section aria-labelledby="live-summary-heading" className="space-y-2">
              <div className="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
                <h2 id="live-summary-heading" className="text-base font-semibold text-neutral-950">Live firm totals</h2>
                <p className="text-xs text-neutral-600">Demo clients never count here.</p>
              </div>
              {live && <MetricsBar metrics={live} label="Live firm totals" testIdPrefix="live" />}
              {hiddenDemoRuns > 0 && (
                <p className="text-xs text-neutral-600" data-testid="hidden-demo-runs">
                  {hiddenDemoRuns} demo {hiddenDemoRuns === 1 ? 'session is' : 'sessions are'} not shown. Turn on Show demo clients to see them.
                </p>
              )}
            </section>

            {demo && (
              <section aria-labelledby="demo-summary-heading" className="space-y-2">
                <div className="flex items-center gap-2">
                  <h2 id="demo-summary-heading" className="text-base font-semibold text-neutral-950">Demo totals</h2>
                  <DemoBadge />
                </div>
                <MetricsBar metrics={demo} label="Demo totals" testIdPrefix="demo" />
              </section>
            )}

            {/* By client */}
            <section aria-labelledby="by-client-heading" className="space-y-2">
              <h2 id="by-client-heading" className="text-base font-semibold text-neutral-950">By client</h2>
              {data.by_client.length === 0 ? (
                <p className="rounded-xl border border-dashed border-neutral-300 bg-white p-4 text-sm text-neutral-600">
                  No sessions logged for these filters yet.
                </p>
              ) : (
                <div className="max-h-[28rem] overflow-auto rounded-xl border border-neutral-200 bg-white" data-testid="by-client-table">
                  <table className="min-w-[44rem] w-full text-left text-sm">
                    <thead className="text-xs uppercase tracking-wide text-neutral-600">
                      <tr>
                        <th scope="col" className="sticky left-0 top-0 z-20 bg-neutral-50 px-3 py-2.5">Client</th>
                        <th scope="col" className="sticky top-0 z-10 bg-neutral-50 px-3 py-2.5 text-right">Runs</th>
                        <th scope="col" className="sticky top-0 z-10 bg-neutral-50 px-3 py-2.5 text-right">Median min</th>
                        <th scope="col" className="sticky top-0 z-10 bg-neutral-50 px-3 py-2.5 text-right">Mean min</th>
                        <th scope="col" className="sticky top-0 z-10 bg-neutral-50 px-3 py-2.5 text-right">Total hours</th>
                        <th scope="col" className="sticky top-0 z-10 bg-neutral-50 px-3 py-2.5 text-right">Errors</th>
                        <th scope="col" className="sticky top-0 z-10 bg-neutral-50 px-3 py-2.5 text-right">Runs with errors</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-neutral-100">
                      {data.by_client.map(row => (
                        <tr key={row.company_id}>
                          <th scope="row" className="sticky left-0 z-[5] bg-white px-3 py-2.5 font-medium text-neutral-950">
                            <span className="flex items-center gap-2">
                              <span className="break-words">{row.company_name}</span>
                              {row.demo && <DemoBadge />}
                            </span>
                          </th>
                          <td className="px-3 py-2.5 text-right tabular-nums">{row.runs_logged}</td>
                          <td className="px-3 py-2.5 text-right tabular-nums">{formatMinutes(row.median_minutes)}</td>
                          <td className="px-3 py-2.5 text-right tabular-nums">{formatMinutes(row.mean_minutes)}</td>
                          <td className="px-3 py-2.5 text-right tabular-nums">{formatHours(row.total_hours)}</td>
                          <td className="px-3 py-2.5 text-right tabular-nums">{row.total_errors}</td>
                          <td className="px-3 py-2.5 text-right tabular-nums">{formatRate(row.error_rate)}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </section>

            {/* Recent sessions */}
            <section aria-labelledby="recent-heading" className="space-y-2">
              <div className="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
                <h2 id="recent-heading" className="text-base font-semibold text-neutral-950">Recent sessions</h2>
                <p className="text-xs text-neutral-600">Latest {data.meta.recent_limit}, newest first (ChST)</p>
              </div>
              <p
                role="status"
                data-testid="remove-feedback"
                className={`min-h-5 text-sm ${removeFeedback?.tone === 'error' ? 'text-danger-700' : 'text-success-700'}`}
              >
                {removeFeedback?.message ?? ''}
              </p>
              {data.sessions.length === 0 ? (
                <p className="rounded-xl border border-dashed border-neutral-300 bg-white p-4 text-sm text-neutral-600">
                  No sessions to show.
                </p>
              ) : (
                <ul className="divide-y divide-neutral-100 rounded-xl border border-neutral-200 bg-white" aria-label="Recent sessions">
                  {data.sessions.map(session => (
                    <li key={session.id} className="flex flex-col gap-2 p-4 sm:flex-row sm:items-start sm:justify-between" data-testid="session-row">
                      <div className="min-w-0 space-y-1">
                        <p className="flex flex-wrap items-center gap-2 font-medium text-neutral-950">
                          <span className="break-words">{session.company_name}</span>
                          {session.demo && <DemoBadge />}
                        </p>
                        <p className="text-sm text-neutral-700">
                          {session.pay_period ? payPeriodLabel(session.pay_period) : 'Not tied to one payroll'} · {session.target_system_label}
                        </p>
                        <p className="text-sm tabular-nums text-neutral-900">
                          {session.minutes_spent} min · {session.error_count} {session.error_count === 1 ? 'error' : 'errors'}
                        </p>
                        {session.error_notes && <p className="break-words text-sm text-neutral-700">{session.error_notes}</p>}
                        <p className="text-xs text-neutral-600">
                          {session.recorded_by_name ?? 'Former staff member'} · {formatChstTimestamp(session.recorded_at)}
                        </p>
                      </div>
                      {canRemoveFor(session.company_id) && (
                        <Button
                          type="button"
                          variant="outline"
                          size="sm"
                          className="min-h-11 shrink-0 self-start sm:min-h-9 sm:pointer-coarse:min-h-11"
                          onClick={() => handleRemove(session)}
                          disabled={removingId !== null}
                          aria-label={`Remove ${session.minutes_spent}-minute session for ${session.company_name}`}
                        >
                          <Trash2 className="mr-1.5 h-4 w-4" aria-hidden="true" />
                          Remove
                        </Button>
                      )}
                    </li>
                  ))}
                </ul>
              )}
            </section>
          </>
        )}
      </div>
    </>
  );
}
