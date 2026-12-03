import { useCallback, useEffect, useMemo, useState, type ReactElement } from 'react';
import { Link, useNavigate } from 'react-router';
import { ArrowLeft, CalendarClock, FileText, RefreshCw, ShieldAlert } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Select } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { formatDate } from '@/lib/display-date';
import { employeeEditPath, employeePath, employeesPath } from '@/lib/routes';
import { ApiError } from '@/services/api';
import {
  w4ExemptRenewalsApi,
  type ClientW4ExemptRenewal,
  type W4ExemptRenewalListResponse,
  type W4ExemptRenewalRow,
  type W4ExemptRenewalRowStatus,
} from '@/services/w4-paper-entry';

const DEV_COMPANY_ID = parseInt(import.meta.env.VITE_COMPANY_ID || '1', 10);

const STATUS_META: Record<
  W4ExemptRenewalRowStatus,
  { label: string; variant: 'danger' | 'warning' | 'default' | 'success' }
> = {
  overdue: { label: 'Overdue', variant: 'danger' },
  renewal_required: { label: 'Needs renewal', variant: 'warning' },
  lapsed: { label: 'Lapsed to Single', variant: 'default' },
  renewed: { label: 'Renewed', variant: 'success' },
};

export function W4ExemptRenewalsPage(): ReactElement {
  const navigate = useNavigate();
  const { user } = useAuth();
  const { activeCompanyId, activeCompany } = useCompany();
  const companyId = activeCompanyId ?? user?.company_id ?? DEV_COMPANY_ID;

  const [report, setReport] = useState<W4ExemptRenewalListResponse | null>(null);
  const [statusFilter, setStatusFilter] = useState<'all' | W4ExemptRenewalRowStatus>('all');
  const [taxYearFilter, setTaxYearFilter] = useState<string>('');
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [moduleOff, setModuleOff] = useState(false);
  const [attempt, setAttempt] = useState(0);

  const loadReport = useCallback((signal?: AbortSignal) => {
    setLoading(true);
    setError(null);
    setModuleOff(false);
    return w4ExemptRenewalsApi
      .list({
        companyId,
        taxYear: taxYearFilter ? Number(taxYearFilter) : undefined,
        signal,
      })
      .then(({ data }) => {
        if (signal?.aborted) return;
        setReport(data);
        setLoading(false);
      })
      .catch((caught: unknown) => {
        if (signal?.aborted) return;
        const errorCode =
          caught instanceof ApiError && caught.data && typeof caught.data === 'object'
            ? (caught.data as { code?: unknown }).code
            : undefined;
        if (caught instanceof ApiError && caught.status === 404 && errorCode === 'module_switched_off') {
          setModuleOff(true);
          setReport(null);
          setLoading(false);
          return;
        }
        setError(caught instanceof Error ? caught.message : 'Could not load exempt W-4 renewal list.');
        setLoading(false);
      });
  }, [companyId, taxYearFilter]);

  useEffect(() => {
    const controller = new AbortController();
    void loadReport(controller.signal);
    return () => controller.abort();
  }, [loadReport, attempt]);

  const filteredRows = useMemo((): W4ExemptRenewalRow[] => {
    const rows = report?.employees ?? [];
    if (statusFilter === 'all') return rows;
    return rows.filter((row) => row.renewal_status === statusFilter);
  }, [report, statusFilter]);

  const returnTo = `${employeesPath(companyId)}/w4-exempt-renewals`;

  return (
    <div>
      <Header
        title="Exempt W-4 Renewals"
        description={
          activeCompany?.name
            ? `Employees at ${activeCompany.name} with Form W-4 exempt claims expiring at the edition deadline.`
            : 'Employees with Form W-4 exempt claims expiring at the edition deadline.'
        }
        actions={
          <Button variant="outline" className="min-h-11 sm:min-h-10" onClick={() => navigate(employeesPath(companyId))}>
            <ArrowLeft className="mr-2 h-4 w-4" aria-hidden="true" />
            Back to Employees
          </Button>
        }
      />

      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        {moduleOff && (
          <Card>
            <CardContent className="space-y-3 py-6">
              <div className="flex items-start gap-3">
                <ShieldAlert className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" aria-hidden="true" />
                <div className="min-w-0 space-y-1">
                  <p className="font-semibold text-neutral-950">Digital W-4 is turned off for this client</p>
                  <p className="text-sm text-neutral-600">
                    Turn on the Digital W-4 module under Client settings → Modules to track structured exempt elections, renewal deadlines, and automatic lapses.
                  </p>
                </div>
              </div>
            </CardContent>
          </Card>
        )}

        {error && (
          <div className="space-y-3">
            <Alert tone="error" role="alert">{error}</Alert>
            <Button type="button" variant="outline" size="sm" onClick={() => setAttempt((n) => n + 1)}>
              <RefreshCw className="mr-2 h-4 w-4" aria-hidden="true" />
              Retry
            </Button>
          </div>
        )}

        {loading && !report && !moduleOff && (
          <p role="status" className="rounded-xl border border-dashed border-neutral-200 bg-neutral-50 px-4 py-6 text-sm text-neutral-600">
            Loading exempt W-4 renewal list…
          </p>
        )}

        {report && (
          <>
            <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
              <MetricCard label="Needs renewal" value={report.counts.renewal_required} tone="warning" />
              <MetricCard label="Overdue" value={report.counts.overdue} tone={report.counts.overdue > 0 ? 'danger' : 'neutral'} />
              <MetricCard label="Lapsed to Single" value={report.counts.lapsed} tone="neutral" />
              <MetricCard label="Renewed" value={report.counts.renewed} tone="success" />
            </div>

            {report.editions.length > 0 && (
              <div className="flex flex-wrap items-center gap-2 rounded-2xl border border-neutral-200 bg-neutral-50/80 px-4 py-3 text-xs text-neutral-700">
                <CalendarClock className="h-4 w-4 shrink-0 text-primary-700" aria-hidden="true" />
                {report.editions.map((edition) => (
                  <span key={edition.year} className="[overflow-wrap:anywhere]">
                    <strong>{edition.year} edition:</strong> renewal due {formatDate(edition.exempt_renewal_deadline)} · automatic lapse {formatDate(edition.lapse_effective_on)}
                  </span>
                ))}
              </div>
            )}

            <Card>
              <CardHeader className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
                <div className="min-w-0">
                  <CardTitle>Expiring exempt elections ({filteredRows.length})</CardTitle>
                  <p className="mt-1 text-xs text-neutral-600">
                    As of {formatDate(report.as_of)} (Guam business date). Employees who do not renew by the deadline automatically lapse to Single with no adjustments.
                  </p>
                </div>
                <div className="flex flex-col gap-2 sm:flex-row sm:items-center">
                  <div className="min-w-[160px]">
                    <label htmlFor="w4-renewal-status-filter" className="sr-only">Filter by status</label>
                    <Select
                      id="w4-renewal-status-filter"
                      value={statusFilter}
                      onChange={(event) => setStatusFilter(event.target.value as 'all' | W4ExemptRenewalRowStatus)}
                    >
                      <option value="all">All statuses ({report.counts.total})</option>
                      <option value="overdue">Overdue ({report.counts.overdue})</option>
                      <option value="renewal_required">Needs renewal ({report.counts.renewal_required})</option>
                      <option value="lapsed">Lapsed ({report.counts.lapsed})</option>
                      <option value="renewed">Renewed ({report.counts.renewed})</option>
                    </Select>
                  </div>
                  {report.editions.length > 1 && (
                    <div className="min-w-[140px]">
                      <label htmlFor="w4-renewal-year-filter" className="sr-only">Filter by exempt tax year</label>
                      <Select
                        id="w4-renewal-year-filter"
                        value={taxYearFilter}
                        onChange={(event) => setTaxYearFilter(event.target.value)}
                      >
                        <option value="">All editions</option>
                        {report.editions.map((edition) => (
                          <option key={edition.year} value={String(edition.year)}>
                            {edition.year} edition
                          </option>
                        ))}
                      </Select>
                    </div>
                  )}
                </div>
              </CardHeader>

              <CardContent>
                {filteredRows.length === 0 ? (
                  <p className="rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-6 text-sm text-neutral-600">
                    No employees match this exempt W-4 renewal filter.
                  </p>
                ) : (
                  <>
                    {/* Mobile card layout (390px) */}
                    <div className="space-y-3 sm:hidden">
                      {filteredRows.map((row) => {
                        const meta = STATUS_META[row.renewal_status];
                        return (
                          <article
                            key={`${row.employee_id}-${row.exempt_tax_year}`}
                            className="space-y-2.5 rounded-2xl border border-neutral-200 bg-white p-4"
                          >
                            <div className="flex flex-wrap items-start justify-between gap-2">
                              <div className="min-w-0">
                                <p className="font-semibold text-neutral-950 [overflow-wrap:anywhere]">{row.employee_name}</p>
                                {row.department_name && (
                                  <p className="text-xs text-neutral-500">{row.department_name}</p>
                                )}
                              </div>
                              <Badge variant={meta.variant}>{meta.label}</Badge>
                            </div>
                            <dl className="grid grid-cols-2 gap-2 text-xs text-neutral-700">
                              <div>
                                <dt className="text-neutral-500">Exempt year</dt>
                                <dd className="font-medium">{row.exempt_tax_year} (Form {row.w4_form_version})</dd>
                              </div>
                              <div>
                                <dt className="text-neutral-500">Renewal due</dt>
                                <dd className="font-medium">{formatDate(row.renewal_due_on)}</dd>
                              </div>
                              <div>
                                <dt className="text-neutral-500">Received</dt>
                                <dd className="font-medium">{row.received_on ? formatDate(row.received_on) : '—'}</dd>
                              </div>
                              <div>
                                <dt className="text-neutral-500">Lapse date</dt>
                                <dd className="font-medium">{formatDate(row.lapse_effective_on)}</dd>
                              </div>
                            </dl>
                            <div className="flex flex-col gap-2 pt-1">
                              <Link
                                to={`${employeeEditPath(companyId, row.employee_id, { returnTo })}#employee-tax`}
                                className="inline-flex min-h-11 items-center justify-center rounded-xl bg-primary-700 px-3.5 text-sm font-semibold text-white hover:bg-primary-800"
                              >
                                Record paper W-4
                              </Link>
                              <Link
                                to={`${employeePath(companyId, row.employee_id, 'pay-setup', { returnTo })}#w4-summary`}
                                className="inline-flex min-h-11 items-center justify-center rounded-xl border border-neutral-300 px-3.5 text-sm font-semibold text-neutral-800 hover:border-primary-300"
                              >
                                <FileText className="mr-1.5 h-4 w-4" aria-hidden="true" />
                                W-4 summary
                              </Link>
                            </div>
                          </article>
                        );
                      })}
                    </div>

                    {/* Desktop table layout (1280px) */}
                    <div className="hidden overflow-x-auto rounded-2xl border border-neutral-200 sm:block">
                      <Table>
                        <TableHeader>
                          <TableRow>
                            <TableHead>Employee</TableHead>
                            <TableHead>Exempt year</TableHead>
                            <TableHead>Renewal deadline</TableHead>
                            <TableHead>Status</TableHead>
                            <TableHead className="text-right">Actions</TableHead>
                          </TableRow>
                        </TableHeader>
                        <TableBody striped>
                          {filteredRows.map((row) => {
                            const meta = STATUS_META[row.renewal_status];
                            return (
                              <TableRow key={`${row.employee_id}-${row.exempt_tax_year}`}>
                                <TableCell>
                                  <p className="font-semibold text-neutral-950">{row.employee_name}</p>
                                  <p className="text-xs text-neutral-500">
                                    {row.department_name || 'No department'}
                                    {row.employee_status !== 'active' ? ` · ${row.employee_status}` : ''}
                                  </p>
                                </TableCell>
                                <TableCell className="whitespace-nowrap text-sm text-neutral-800">
                                  <p className="font-medium">{row.exempt_tax_year}</p>
                                  <p className="text-xs text-neutral-500">
                                    Form {row.w4_form_version}
                                    {row.received_on ? ` · Rec'd ${formatDate(row.received_on)}` : ''}
                                  </p>
                                </TableCell>
                                <TableCell className="whitespace-nowrap text-sm text-neutral-800">
                                  <p className="font-medium">{formatDate(row.renewal_due_on)}</p>
                                  <p className="text-xs text-neutral-500">Lapses {formatDate(row.lapse_effective_on)}</p>
                                </TableCell>
                                <TableCell>
                                  <Badge variant={meta.variant}>{meta.label}</Badge>
                                  {row.upcoming_replacement_effective_on && row.renewal_status !== 'renewed' && (
                                    <p className="mt-1 text-xs text-neutral-500">
                                      Later W-4 eff. {formatDate(row.upcoming_replacement_effective_on)}
                                    </p>
                                  )}
                                </TableCell>
                                <TableCell className="text-right">
                                  <div className="inline-flex flex-wrap justify-end gap-2">
                                    <Link
                                      to={`${employeePath(companyId, row.employee_id, 'pay-setup', { returnTo })}#w4-summary`}
                                      className="inline-flex min-h-9 items-center rounded-lg border border-neutral-300 px-3 text-xs font-semibold text-neutral-800 hover:border-primary-300 hover:text-primary-800"
                                    >
                                      W-4 summary
                                    </Link>
                                    <Link
                                      to={`${employeeEditPath(companyId, row.employee_id, { returnTo })}#employee-tax`}
                                      className="inline-flex min-h-9 items-center rounded-lg bg-primary-700 px-3 text-xs font-semibold text-white hover:bg-primary-800"
                                    >
                                      Record paper W-4
                                    </Link>
                                  </div>
                                </TableCell>
                              </TableRow>
                            );
                          })}
                        </TableBody>
                      </Table>
                    </div>
                  </>
                )}
              </CardContent>
            </Card>
          </>
        )}
      </div>
    </div>
  );
}

function MetricCard({
  label,
  value,
  tone,
}: {
  label: string;
  value: number;
  tone: 'warning' | 'danger' | 'success' | 'neutral';
}) {
  const styles = {
    warning: 'border-amber-200 bg-amber-50/70 text-amber-950',
    danger: 'border-red-200 bg-red-50/70 text-red-950',
    success: 'border-emerald-200 bg-emerald-50/70 text-emerald-950',
    neutral: 'border-neutral-200 bg-white text-neutral-950',
  }[tone];

  return (
    <div className={`rounded-2xl border p-4 ${styles}`}>
      <p className="text-xs font-semibold uppercase tracking-wide opacity-80">{label}</p>
      <p className="mt-1 font-display text-2xl font-extrabold tabular-nums">{value}</p>
    </div>
  );
}

export function ClientW4ExemptRenewalsPage(): ReactElement {
  const { user } = useAuth();
  const { activeCompanyId } = useCompany();
  const companyId = activeCompanyId ?? user?.company_id ?? DEV_COMPANY_ID;
  const [state, setState] = useState<{ rows?: ClientW4ExemptRenewal[]; error?: string }>({});
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    void w4ExemptRenewalsApi.clientList(companyId, controller.signal)
      .then(({ data }) => { if (!controller.signal.aborted) setState({ rows: data.employees }); })
      .catch(() => { if (!controller.signal.aborted) setState({ error: 'The renewal list could not be loaded.' }); });
    return () => controller.abort();
  }, [companyId, attempt]);

  return (
    <>
      <Header title="Exempt W-4 Renewals" actions={<Link className="text-sm underline" to={employeesPath(companyId)}>Back to Employees</Link>} />
      <div className="space-y-3 p-4 sm:p-6 lg:p-8">
        {state.error && <Alert tone="error">{state.error} <Button type="button" variant="outline" onClick={() => { setState({}); setAttempt(n => n + 1); }}>Retry</Button></Alert>}
        {!state.rows && !state.error && <p role="status">Loading renewal list…</p>}
        {state.rows?.length === 0 && <p>No employees are listed for renewal.</p>}
        {state.rows?.map(row => (
          <article key={`${row.employee_id}-${row.renewal_due_on}`} className="flex flex-wrap items-center justify-between gap-3 rounded-xl border p-4 text-sm">
            <div>
              <Link className="font-semibold underline" to={employeePath(companyId, row.employee_id)}>{row.employee_name}</Link>
              <p>Renewal due {formatDate(row.renewal_due_on)}</p>
            </div>
            <Badge variant={STATUS_META[row.renewal_status].variant}>{row.renewal_status === 'lapsed' ? 'Lapsed' : STATUS_META[row.renewal_status].label}</Badge>
          </article>
        ))}
      </div>
    </>
  );
}
