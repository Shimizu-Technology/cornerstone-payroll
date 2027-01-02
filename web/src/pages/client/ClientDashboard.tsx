import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useEffect, useState, type ReactElement } from 'react';
import { Link, useNavigate } from 'react-router';
import { CalendarDays, FolderOpen, Users } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { ListRowsSkeleton, LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { PayrollFilesEntry } from '@/components/payroll-submissions/PayrollFilesEntry';
import { clientDashboardApi, clientPayPeriodsApi, clientReportsApi, type ClientDashboardSummary, type ClientPayrollHistoryResponse } from '@/services/api';
import { formatCurrency } from '@/lib/utils';
import { hasPortalSubmittableAdapter } from '@/lib/importSources';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { useCompany } from '@/contexts/CompanyContext';
import { OpenPeriodStatus } from '@/components/payroll/OpenPeriodStatus';
import { clientPayrollStatus, clientPayRunStatus, clientRunPurposeLabel } from '@/lib/clientPayrollStatus';
import { employeesPath, importedPayRunPath, newEmployeePath, payRunPath, payRunsPath } from '@/lib/routes';

import { supportToken } from '@/support/grant';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { ClientAttentionCard, ClientNextActionCard } from './ClientDashboardNextAction';
import { OpenFileRequestsCard } from './OpenFileRequestsCard';
import { NoSendByDaysNote } from '@/components/client-portal/NoSendByDaysNote';
import { YEAR_COST_ANCHOR } from './ClientYearPayrollCost';

type ClientDashboardStats = Awaited<ReturnType<typeof clientReportsApi.dashboard>>['stats'];
/** Companies whose dashboard came back with no recent payrolls this session, so a return visit doesn't reserve the card. */
const withoutRecentPayrolls = new Set<number | null>();

interface ClientDashboardPayload {
  companyId: number | null;
  stats: ClientDashboardStats;
}

// summary null: the request failed, so the existing dashboard shows.
type SummaryResult = {
  companyId: number | null;
  summary: ClientDashboardSummary | null;
};

type PayrollResult = {
  companyId: number | null;
  attempt: number;
  payroll: ClientPayrollHistoryResponse | null;
};

function isPayrollDate(value: unknown): boolean {
  return typeof value === 'string' && Number.isFinite(Date.parse(value));
}

function isPayrollId(value: unknown): boolean {
  return typeof value === 'number' && Number.isSafeInteger(value) && value > 0;
}

function hasRenderablePayroll(payroll: ClientPayrollHistoryResponse): boolean {
  if (!Array.isArray(payroll?.pay_periods)) return false;
  if (!payroll.pay_periods.every(period => period && (
    period.can_decide_payroll_review !== true || (
      isPayrollId(period.id) && isPayrollDate(period.start_date) &&
      isPayrollDate(period.end_date) && isPayrollDate(period.pay_date) &&
      typeof (period.client_review_status ?? period.status) === 'string'
    )
  ))) return false;

  const open = payroll.open_period;
  return open == null || (
    isPayrollDate(open.start_date) && isPayrollDate(open.end_date) &&
    (open.pay_date == null || isPayrollDate(open.pay_date)) &&
    typeof open.client_payroll_status === 'string' &&
    (open.review_pay_period_id == null
      ? typeof open.ref === 'string' && /^(?:\d+|\d{4}-\d{2}-\d{2}_\d{4}-\d{2}-\d{2})$/.test(open.ref)
      : isPayrollId(open.review_pay_period_id))
  );
}

export function ClientDashboard(): ReactElement {
  const navigate = useNavigate();
  const viewOnly = useClientViewOnly();
  const { activeCompany, activeCompanyId } = useCompany();
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [dashboardPayload, setDashboardPayload] = useState<ClientDashboardPayload | null>(null);
  const stats = dashboardPayload?.companyId === activeCompanyId ? dashboardPayload.stats : null;
  const [payrollAttempt, setPayrollAttempt] = useState(0);
  const [payrollResult, setPayrollResult] = useState<PayrollResult | null>(null);
  const currentPayroll = payrollResult?.companyId === activeCompanyId && payrollResult.attempt === payrollAttempt
    ? payrollResult
    : null;
  const payroll = currentPayroll?.payroll;
  const [summaryResult, setSummaryResult] = useState<SummaryResult | null>(null);
  const currentSummary = summaryResult?.companyId === activeCompanyId ? summaryResult : null;
  // payroll.firm_ops on: one server-chosen next action replaces the approval
  // card and the files card, so the two can never disagree.
  const firmOps = currentSummary?.summary?.enabled === true ? currentSummary.summary : null;
  const summaryPending = activeCompanyId != null && !currentSummary;
  const nextPayday = currentSummary?.summary?.enabled === false ? currentSummary.summary.next_payday ?? null : null;
  // January's $0.00 says which year it is, and that no payday has finished in it yet.
  const totals = stats?.ytd_totals;
  const yearSoFar = totals?.year
    ? totals.payroll_count > 0 ? `${totals.year} so far` : totals.total_payroll_cost ? `${totals.year}, from earlier records` : `${totals.year}, no finished paydays yet`
    : null;
  const attention = payroll?.pay_periods.filter(period => period.can_decide_payroll_review === true) ?? [];
  const open = payroll?.open_period;
  const openReview = payroll?.pay_periods.find(period => period.id === open?.review_pay_period_id);
  const employeeListHref = activeCompanyId ? employeesPath(activeCompanyId) : '/employees';
  const newEmployeeHref = activeCompanyId ? newEmployeePath(activeCompanyId) : '/employees/new';
  const payRunListHref = activeCompanyId ? payRunsPath(activeCompanyId) : '/pay-periods';
  const payRunHref = (payRunId: number, imported = false): string => activeCompanyId
    ? imported ? importedPayRunPath(activeCompanyId, payRunId) : payRunPath(activeCompanyId, payRunId)
    : `/pay-periods/${payRunId}`;

  useEffect((): (() => void) => {
    let cancelled = false;
    const requestedCompanyId = activeCompanyId;

    const load = async (): Promise<void> => {
      setLoading(true);
      setError(null);
      setDashboardPayload(null);
      try {
        const dashboard = await clientReportsApi.dashboard();
        if (cancelled) return;
        if (dashboard.stats?.recent_payrolls?.length) withoutRecentPayrolls.delete(requestedCompanyId);
        else withoutRecentPayrolls.add(requestedCompanyId);
        setDashboardPayload({
          companyId: requestedCompanyId,
          stats: dashboard.stats,
        });
      } catch (err) {
        if (!cancelled) {
          setError(err instanceof Error ? err.message : 'Failed to load portal dashboard');
        }
      } finally {
        if (!cancelled) setLoading(false);
      }
    };

    void load();
    return (): void => { cancelled = true; };
  }, [activeCompanyId, setError]);

  useEffect((): (() => void) => {
    let cancelled = false;

    const loadPayroll = async (): Promise<void> => {
      let payroll: ClientPayrollHistoryResponse | null = null;
      try {
        const response = await clientPayPeriodsApi.list({ status: 'approved', per_page: 100 }, activeCompanyId ?? undefined);
        if (hasRenderablePayroll(response)) payroll = response;
      } catch {
        // Keep approval failures local to the attention card.
      }

      if (!cancelled) setPayrollResult({ companyId: activeCompanyId, attempt: payrollAttempt, payroll });
    };

    void loadPayroll();
    return (): void => { cancelled = true; };
  }, [activeCompanyId, payrollAttempt]);

  useEffect((): (() => void) => {
    if (activeCompanyId == null) return () => {};
    let cancelled = false;
    let version = 0;
    const requestedCompanyId = activeCompanyId;
    const loadSummary = async (): Promise<void> => {
      const request = ++version;
      try {
        const summary = (await clientDashboardApi.summary(undefined, requestedCompanyId)).data;
        if (!cancelled && request === version) setSummaryResult({ companyId: requestedCompanyId, summary });
      } catch {
        // First load falls back to the existing dashboard; a failed refresh keeps what is shown.
        if (!cancelled && request === version) {
          setSummaryResult(current => current?.companyId === requestedCompanyId ? current : { companyId: requestedCompanyId, summary: null });
        }
      }
    };
    void loadSummary();
    // Same live triggers as the portal counts: new portal work, or coming back to the tab.
    const refresh = (): void => { void loadSummary(); };
    window.addEventListener('focus', refresh);
    window.addEventListener('portal-work-changed', refresh);
    return (): void => {
      cancelled = true;
      window.removeEventListener('focus', refresh);
      window.removeEventListener('portal-work-changed', refresh);
    };
  }, [activeCompanyId]);

  // The job waiting comes first. With nothing to approve that's the files card, and a payroll the
  // files card already covers isn't listed a second time under it.
  const usesFilesCard = hasPortalSubmittableAdapter(activeCompany);
  const filesFirst = usesFilesCard && attention.length === 0;
  const filesCardCoversIt = filesFirst && Boolean(payroll) && (open ? !open.review_pay_period_id : !nextPayday);
  const attentionCard = filesCardCoversIt ? null : (
    <Card key="attention">
      <CardHeader>
        <h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">{payroll && filesFirst && !attention.length ? 'Next payroll' : 'Needs your attention'}</h2>
      </CardHeader>
      <CardContent className="space-y-3 text-sm">
        {!currentPayroll && <LoadingRegion label="Checking for payroll approvals…" className="space-y-2">
          <Skeleton className="h-4 w-3/4" /><Skeleton className="h-4 w-1/2" />
        </LoadingRegion>}
        {currentPayroll && !payroll && (
          <div>
            <p role="alert">Couldn't check for payroll approvals.</p>
            <Button variant="outline" size="sm" className="mt-2 min-h-11 sm:min-h-11" onClick={() => setPayrollAttempt(attempt => attempt + 1)}>
              Try again
            </Button>
          </div>
        )}
        {payroll && (
          attention.length ? (
            <ul className="space-y-3">
              {attention.map(period => {
                const purposeLabel = clientRunPurposeLabel(period);
                return (
                <li key={period.id}>
                  <div className="flex flex-wrap items-center gap-2">
                    <p className="font-medium">Payroll for {formatDateRange(period.start_date, period.end_date)} is ready for your approval.</p>
                    {purposeLabel && <Badge variant="info">{purposeLabel}</Badge>}
                  </div>
                  <p>Pay date {formatDate(period.pay_date)} · {clientPayRunStatus(period)}</p>
                  <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={payRunHref(period.id)}>
                    Open payroll preview
                  </Link>
                </li>
                );
              })}
            </ul>
          ) : filesFirst || open?.client_state === 'changes_requested'
            // The files card above, or the Next payroll line below, already says what's happening.
            ? null
            : <p>No payroll needs your approval right now.</p>
        )}
        {open && openReview?.can_decide_payroll_review !== true && (
          <div className={filesFirst && !attention.length ? undefined : 'border-t border-neutral-200 pt-3'}>
            <p className="font-medium">{filesFirst && !attention.length ? '' : 'Next payroll · '}{formatDateRange(open.start_date, open.end_date)}</p>
            <OpenPeriodStatus period={open} />
            <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={open.review_pay_period_id ? payRunHref(open.review_pay_period_id) : `/payroll-files/${encodeURIComponent(open.ref)}`}>
              {open.review_pay_period_id ? 'Open payroll preview' : 'Open pay period files'}
            </Link>
          </div>
        )}
        {!open && nextPayday && (
          <div className={filesFirst && !attention.length ? undefined : 'border-t border-neutral-200 pt-3'}>
            <p className="font-medium">Next payday {formatDate(nextPayday.date)}</p>
            {nextPayday.expected && <p>Expected, from your pay schedule. The date is set when payroll for this period starts.</p>}
          </div>
        )}
      </CardContent>
    </Card>
  );

  return (
    <div>
      <Header
        title="Dashboard"
        description={viewOnly ? 'See employees, payroll and shared documents.' : 'Manage employees, review payroll, and securely share documents.'}
        mobileSticky={false}
        actions={!supportToken && !viewOnly && (
          <div className="hidden sm:block">
            <Button variant="outline" onClick={() => navigate(newEmployeeHref)}>Add employee</Button>
          </div>
        )}
      />

      <div className="space-y-6 p-4 sm:space-y-8 sm:p-6 lg:p-8">
        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
        )}

        {/* Files the firm asked for, whether or not the firm's dashboard is on. */}
        <OpenFileRequestsCard requests={currentSummary?.summary?.open_file_requests ?? []}
          readOnly={viewOnly || Boolean(supportToken) || (firmOps ? !firmOps.can_act : false)} />

        {summaryPending ? (
          <Card aria-busy="true">
            <CardHeader>
              <h2 className="font-display text-lg font-bold tracking-tight text-neutral-950">Needs your attention</h2>
            </CardHeader>
            <CardContent className="min-h-24 text-sm">
              <LoadingRegion label="Checking for payroll approvals…" className="space-y-2">
                <Skeleton className="h-4 w-3/4" /><Skeleton className="h-4 w-1/2" /><Skeleton className="h-4 w-40" />
              </LoadingRegion>
            </CardContent>
          </Card>
        ) : firmOps && activeCompanyId != null ? (
          <div className="grid gap-4 sm:gap-6 lg:grid-cols-5">
            <div className="lg:col-span-3">
              <ClientNextActionCard action={firmOps.next_action ?? { kind: 'none' }} companyId={activeCompanyId} acceptsFiles={firmOps.accepts_files === true} readOnly={!firmOps.can_act} />
            </div>
            <div className="lg:col-span-2">
              <ClientAttentionCard items={firmOps.attention_items} pendingChanges={firmOps.pending_changes} companyId={activeCompanyId} />
            </div>
          </div>
        ) : (<>
        {/* Keyed, so a card that moves keeps what it loaded: an approval goes first, else the files to send. */}
        {filesFirst ? [<PayrollFilesEntry key="files" />, attentionCard] : [attentionCard, <PayrollFilesEntry key="files" />]}
        {/* Firm tools off, so the firm's send-by and approve-by days aren't here. */}
        {currentSummary?.summary?.enabled === false && <NoSendByDaysNote />}
        </>)}

        <div className="grid grid-cols-2 gap-3 sm:gap-6">
          <PortalStat
            label="Active employees"
            loading={loading}
            value={String(stats?.active_employees ?? 0)}
            sublabel={loading ? undefined : `${stats?.total_employees ?? 0} on file in all`}
            icon={<Users className="h-5 w-5" />}
          />
          <PortalStat
            label="This year's payroll cost"
            loading={loading}
            value={stats?.ytd_totals?.total_payroll_cost == null ? '—' : formatCurrency(stats.ytd_totals.total_payroll_cost)}
            sublabel={loading ? undefined : <>
              {yearSoFar && <span className="block">{yearSoFar}</span>}
              <Link to={`/reports#${YEAR_COST_ANCHOR}`} className="font-medium text-primary-800 underline underline-offset-2">What's in it</Link>
            </>}
            icon={<CalendarDays className="h-5 w-5" />}
          />
        </div>

        <div className="grid gap-4 sm:gap-6 md:grid-cols-2 lg:grid-cols-3">
          <QuickLink
            title="Employees"
            description={viewOnly ? 'See employee records' : 'Add and update employee records'}
            icon={<Users className="h-5 w-5" />}
            onClick={() => navigate(employeeListHref)}
          />
          <QuickLink
            title="Pay periods"
            description="Review payroll runs and employee pay"
            icon={<CalendarDays className="h-5 w-5" />}
            onClick={() => navigate(payRunListHref)}
          />
          <QuickLink
            title="Documents"
            description={viewOnly ? 'See company and employee files' : 'Store company and employee files'}
            icon={<FolderOpen className="h-5 w-5" />}
            onClick={() => navigate('/documents')}
          />
        </div>

        {!supportToken && !viewOnly && (
          <div className="sm:hidden">
            <Button variant="outline" className="w-full" onClick={() => navigate(newEmployeeHref)}>Add employee</Button>
          </div>
        )}

        {loading && !withoutRecentPayrolls.has(activeCompanyId) ? (
          <Card>
            <CardHeader>
              <CardTitle>Recent payrolls</CardTitle>
            </CardHeader>
            <CardContent>
              <LoadingRegion label="Loading recent payrolls"><ListRowsSkeleton rows={3} /></LoadingRegion>
            </CardContent>
          </Card>
        ) : stats?.recent_payrolls?.length ? (
          <Card>
            <CardHeader>
              <CardTitle>Recent payrolls</CardTitle>
              <CardDescription>
                {stats.recent_payrolls.some((payroll) => payroll.total_payroll_cost != null)
                  && 'Total cost is pay before taxes plus the taxes and benefits your business pays. '}
                Take-home pay is what your staff get after taxes and deductions.
              </CardDescription>
            </CardHeader>
            <CardContent className="space-y-3">
              {stats.recent_payrolls.map((payroll) => {
                const purposeLabel = clientRunPurposeLabel(payroll);
                return (
                <button
                  key={payroll.key ?? payroll.id}
                  type="button"
                  onClick={() => navigate(payRunHref(payroll.id, payroll.record_type === 'imported'))}
                  className="flex w-full flex-wrap items-start justify-between gap-2 rounded-xl border border-transparent px-3 py-3 text-left transition-all hover:border-primary-200 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500"
                >
                  <div className="min-w-0">
                    <div className="flex flex-wrap items-center gap-2">
                      <p className="font-medium text-neutral-900">{formatDateRange(payroll.start_date, payroll.end_date) || payroll.period_description}</p>
                      {purposeLabel && <Badge variant="info">{purposeLabel}</Badge>}
                    </div>
                    <p className="text-sm text-neutral-500">
                      {formatDate(payroll.pay_date)} · {payroll.employee_count} {payroll.employee_count === 1 ? 'employee' : 'employees'} · {clientPayrollStatus(payroll.record_type === 'imported' ? 'locked' : 'committed')}
                    </p>
                  </div>
                  <dl className="flex shrink-0 gap-6 tabular-nums sm:text-right">
                    {payroll.total_payroll_cost != null && <div>
                      <dt className="text-xs text-neutral-600">Total cost</dt>
                      <dd className="font-semibold text-neutral-950">{formatCurrency(Number(payroll.total_payroll_cost))}</dd>
                    </div>}
                    <div>
                      <dt className="text-xs text-neutral-600">Take-home pay</dt>
                      <dd className="font-semibold text-neutral-700">{formatCurrency(payroll.total_net)}</dd>
                    </div>
                  </dl>
                </button>
                );
              })}
            </CardContent>
          </Card>
        ) : null}
      </div>
    </div>
  );
}

interface PortalStatProps {
  label: string;
  value: string;
  sublabel?: React.ReactNode;
  icon: React.ReactNode;
  loading?: boolean;
}

function PortalStat({
  label,
  value,
  sublabel,
  icon,
  loading = false,
}: PortalStatProps): ReactElement {
  return (
    <Card>
      <CardContent className="p-4 sm:p-6">
        <div className="flex items-start justify-between gap-2">
          <p className="text-xs font-medium text-neutral-500 sm:text-sm">{label}</p>
          <div className="shrink-0 rounded-xl bg-primary-50 p-2 text-primary-700">{icon}</div>
        </div>
        {loading ? <div aria-hidden="true">
          <Skeleton className="mt-2 h-7 w-20 sm:mt-3 sm:h-9" />
          <Skeleton className="mt-1.5 h-3 w-24 sm:mt-2 sm:h-4" />
        </div> : <>
          <p className="mt-2 break-words text-xl font-semibold tracking-tight text-neutral-900 tabular-nums sm:mt-3 sm:text-3xl">{value}</p>
          {sublabel && <p className="mt-1 text-xs text-neutral-500 sm:mt-1.5 sm:text-sm">{sublabel}</p>}
        </>}
      </CardContent>
    </Card>
  );
}

interface QuickLinkProps {
  title: string;
  description: string;
  icon: React.ReactNode;
  onClick: () => void;
}

function QuickLink({
  title,
  description,
  icon,
  onClick,
}: QuickLinkProps): ReactElement {
  return (
    <Card className="hover:-translate-y-0.5 hover:border-primary-300">
      <CardContent className="pt-6">
        <button type="button" onClick={onClick} className="w-full text-left focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500">
        <div className="flex items-center gap-4">
          <div className="rounded-xl bg-primary-100 p-3 text-primary-700">{icon}</div>
          <div>
            <p className="font-medium text-neutral-900">{title}</p>
            <p className="text-sm text-neutral-500">{description}</p>
          </div>
        </div>
        </button>
      </CardContent>
    </Card>
  );
}
